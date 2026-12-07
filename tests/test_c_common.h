#ifndef DEVITRIFY_TEST_C_COMMON_H
#define DEVITRIFY_TEST_C_COMMON_H

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int dv_tests_run = 0;
static int dv_tests_failed = 0;
static int dv_current_test_failed = 0;
static const char *dv_current_test_name = "";

#define DV_FAILF(fmt, ...)                                                    \
    do {                                                                      \
        fprintf(stderr, "  [FAIL] %s (%s:%d): " fmt "\n",                     \
                dv_current_test_name, __FILE__, __LINE__, ##__VA_ARGS__);     \
        dv_current_test_failed = 1;                                           \
    } while (0)

#define DV_ASSERT(cond)                                                       \
    do {                                                                      \
        if (!(cond)) {                                                        \
            DV_FAILF("assertion failed: %s", #cond);                          \
            return;                                                           \
        }                                                                     \
    } while (0)

#define DV_ASSERT_MSG(cond, msg)                                              \
    do {                                                                      \
        if (!(cond)) {                                                        \
            DV_FAILF("%s (expr: %s)", (msg), #cond);                          \
            return;                                                           \
        }                                                                     \
    } while (0)

#define DV_ASSERT_EQ(expected, actual)                                        \
    do {                                                                      \
        long long _dv_exp = (long long)(expected);                            \
        long long _dv_act = (long long)(actual);                              \
        if (_dv_exp != _dv_act) {                                             \
            DV_FAILF("expected %lld (%s), got %lld (%s)",                     \
                     _dv_exp, #expected, _dv_act, #actual);                   \
            return;                                                           \
        }                                                                     \
    } while (0)

#define DV_ASSERT_UEQ(expected, actual)                                       \
    do {                                                                      \
        unsigned long long _dv_exp = (unsigned long long)(expected);          \
        unsigned long long _dv_act = (unsigned long long)(actual);            \
        if (_dv_exp != _dv_act) {                                             \
            DV_FAILF("expected 0x%llx (%s), got 0x%llx (%s)",                 \
                     _dv_exp, #expected, _dv_act, #actual);                   \
            return;                                                           \
        }                                                                     \
    } while (0)

#define DV_ASSERT_NEQ(unexpected, actual)                                     \
    do {                                                                      \
        long long _dv_unexp = (long long)(unexpected);                        \
        long long _dv_act = (long long)(actual);                              \
        if (_dv_unexp == _dv_act) {                                           \
            DV_FAILF("did not expect %lld (%s)", _dv_act, #actual);           \
            return;                                                           \
        }                                                                     \
    } while (0)

#define DV_ASSERT_STR_EQ(expected, actual)                                    \
    do {                                                                      \
        const char *_dv_exp = (expected);                                     \
        const char *_dv_act = (actual);                                       \
        if (!_dv_exp || !_dv_act || strcmp(_dv_exp, _dv_act) != 0) {          \
            DV_FAILF("expected \"%s\", got \"%s\"",                           \
                     _dv_exp ? _dv_exp : "(null)",                            \
                     _dv_act ? _dv_act : "(null)");                           \
            return;                                                           \
        }                                                                     \
    } while (0)

#define DV_ASSERT_STR_CONTAINS(haystack, needle)                              \
    do {                                                                      \
        const char *_dv_hay = (haystack);                                     \
        const char *_dv_ndl = (needle);                                       \
        if (!_dv_hay || !_dv_ndl || strstr(_dv_hay, _dv_ndl) == NULL) {       \
            DV_FAILF("expected \"%s\" to contain \"%s\"",                     \
                     _dv_hay ? _dv_hay : "(null)",                            \
                     _dv_ndl ? _dv_ndl : "(null)");                           \
            return;                                                           \
        }                                                                     \
    } while (0)

#define DV_ASSERT_PTR_NULL(ptr)                                               \
    do {                                                                      \
        const void *_dv_p = (const void *)(ptr);                              \
        if (_dv_p != NULL) {                                                  \
            DV_FAILF("expected NULL (%s), got %p", #ptr, _dv_p);              \
            return;                                                           \
        }                                                                     \
    } while (0)

#define DV_ASSERT_PTR_NOT_NULL(ptr)                                           \
    do {                                                                      \
        const void *_dv_p = (const void *)(ptr);                              \
        if (_dv_p == NULL) {                                                  \
            DV_FAILF("expected non-NULL (%s)", #ptr);                         \
            return;                                                           \
        }                                                                     \
    } while (0)

#define DV_ASSERT_DOUBLE_NEAR(expected, actual, tol)                          \
    do {                                                                      \
        double _dv_exp = (double)(expected);                                  \
        double _dv_act = (double)(actual);                                    \
        double _dv_tol = (double)(tol);                                       \
        if (fabs(_dv_exp - _dv_act) > _dv_tol) {                              \
            DV_FAILF("expected %.6f +/- %.6f, got %.6f (%s)",                 \
                     _dv_exp, _dv_tol, _dv_act, #actual);                     \
            return;                                                           \
        }                                                                     \
    } while (0)

#define DV_RUN_TEST(fn)                                                       \
    do {                                                                      \
        dv_tests_run++;                                                       \
        dv_current_test_failed = 0;                                           \
        dv_current_test_name = #fn;                                           \
        fn();                                                                 \
        if (dv_current_test_failed) {                                         \
            dv_tests_failed++;                                                \
        } else {                                                              \
            printf("  [PASS] %s\n", #fn);                                     \
        }                                                                     \
    } while (0)

#define DV_TEST_SUMMARY(suite_name)                                           \
    do {                                                                      \
        printf("[%s] %d/%d tests passed.\n",                                  \
               (suite_name), dv_tests_run - dv_tests_failed, dv_tests_run);   \
        return dv_tests_failed ? 1 : 0;                                       \
    } while (0)

#endif /* DEVITRIFY_TEST_C_COMMON_H */
