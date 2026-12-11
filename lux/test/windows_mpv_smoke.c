/* Windows x64 libmpv + FFmpeg LGPL 运行期冒烟测试
 *
 * 在 GitHub Actions windows-latest 上直接加载打包后的 bin/libmpv-2.dll 与
 * avutil-*.dll,验证:
 *   1. LoadLibraryW 加载 libmpv-2.dll 成功(验证 PE 依赖闭包在无额外 PATH 干预下
 *      由同目录 bin/ + Windows 系统 DLL 完整解析);
 *   2. 若传入 avutil DLL 路径,调用 avutil_license() 断言返回以 "LGPL" 开头;
 *   3. 验证桌面端 Free/Pro 关键选项全部被 libmpv 接受:
 *        - vo=gpu / vo=gpu-next
 *        - gpu-api=d3d11
 *        - hwdec=d3d11va / hwdec=d3d11va-copy
 *        - ao=wasapi / audio-exclusive=yes / audio-spdif=ac3,eac3,dts,dts-hd,truehd
 *        - sub-codepage=auto (uchardet + win-iconv)
 *        - target-colorspace-hint=auto
 *   4. 若提供合成夹具路径,使用 vo=null + ao=null 完整播放到 EOF,证明解封装 + 解码链路正常。
 *
 * 用法: windows_mpv_smoke.exe <bin-dir> [fixture.mkv]
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <mpv/client.h>

typedef mpv_handle *(*fn_mpv_create)(void);
typedef int (*fn_mpv_set_option_string)(mpv_handle *, const char *, const char *);
typedef int (*fn_mpv_initialize)(mpv_handle *);
typedef int (*fn_mpv_command)(mpv_handle *, const char **);
typedef mpv_event *(*fn_mpv_wait_event)(mpv_handle *, double);
typedef void (*fn_mpv_terminate_destroy)(mpv_handle *);
typedef void (*fn_mpv_destroy)(mpv_handle *);
typedef const char *(*fn_mpv_error_string)(int);
typedef const char *(*fn_avutil_license)(void);

static int failures = 0;

static void fail(const char *msg, const char *detail)
{
    fprintf(stderr, "[FAIL] %s%s%s\n", msg, detail ? ": " : "", detail ? detail : "");
    failures++;
}

static void pass(const char *msg)
{
    printf("[ok]   %s\n", msg);
}

static int find_first_dll(const char *dir, const char *pattern, char *out, size_t out_sz)
{
    char search[MAX_PATH];
    snprintf(search, sizeof search, "%s\\%s", dir, pattern);
    WIN32_FIND_DATAA fd;
    HANDLE fh = FindFirstFileA(search, &fd);
    if (fh == INVALID_HANDLE_VALUE)
        return 0;
    snprintf(out, out_sz, "%s\\%s", dir, fd.cFileName);
    FindClose(fh);
    return 1;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: %s <bin-dir> [fixture.mkv]\n", argv[0]);
        return 2;
    }
    const char *bin_dir = argv[1];
    const char *fixture = (argc >= 3 && argv[2][0]) ? argv[2] : NULL;

    if (!SetDllDirectoryA(bin_dir)) {
        fail("SetDllDirectoryA failed", bin_dir);
        return 1;
    }

    char mpv_path[MAX_PATH];
    snprintf(mpv_path, sizeof mpv_path, "%s\\libmpv-2.dll", bin_dir);
    HMODULE hmpv = LoadLibraryA(mpv_path);
    if (!hmpv) {
        char buf[64];
        snprintf(buf, sizeof buf, "GetLastError=%lu", (unsigned long)GetLastError());
        fail("LoadLibraryA(libmpv-2.dll) failed", buf);
        return 1;
    }
    pass("LoadLibraryA(libmpv-2.dll) succeeded");

    char avutil_path[MAX_PATH];
    if (find_first_dll(bin_dir, "avutil-*.dll", avutil_path, sizeof avutil_path)) {
        HMODULE havu = LoadLibraryA(avutil_path);
        if (!havu) {
            fail("LoadLibraryA(avutil-*.dll) failed", avutil_path);
        } else {
            fn_avutil_license p_lic = (fn_avutil_license)GetProcAddress(havu, "avutil_license");
            if (!p_lic) {
                fail("avutil_license symbol missing", avutil_path);
            } else {
                const char *lic = p_lic();
                printf("       avutil_license: %s\n", lic ? lic : "(null)");
                if (lic && strncmp(lic, "LGPL", 4) == 0 && !strstr(lic, "nonfree")) {
                    pass("avutil_license starts with LGPL (nonfree absent)");
                } else {
                    fail("avutil_license is not LGPL", lic ? lic : "(null)");
                }
            }
            FreeLibrary(havu);
        }
    } else {
        fail("avutil-*.dll not found in bin dir", bin_dir);
    }

    fn_mpv_create p_create = (fn_mpv_create)GetProcAddress(hmpv, "mpv_create");
    fn_mpv_set_option_string p_setopt = (fn_mpv_set_option_string)GetProcAddress(hmpv, "mpv_set_option_string");
    fn_mpv_initialize p_init = (fn_mpv_initialize)GetProcAddress(hmpv, "mpv_initialize");
    fn_mpv_command p_cmd = (fn_mpv_command)GetProcAddress(hmpv, "mpv_command");
    fn_mpv_wait_event p_wait = (fn_mpv_wait_event)GetProcAddress(hmpv, "mpv_wait_event");
    fn_mpv_terminate_destroy p_term = (fn_mpv_terminate_destroy)GetProcAddress(hmpv, "mpv_terminate_destroy");
    fn_mpv_destroy p_destroy = (fn_mpv_destroy)GetProcAddress(hmpv, "mpv_destroy");
    fn_mpv_error_string p_err = (fn_mpv_error_string)GetProcAddress(hmpv, "mpv_error_string");

    if (!p_create || !p_setopt || !p_init || !p_cmd || !p_wait || !p_term || !p_destroy || !p_err) {
        fail("required mpv_* exports missing", NULL);
        FreeLibrary(hmpv);
        return 1;
    }

    /* 1. 验证 Windows 桌面端 Free/Pro 核心选项全部被 libmpv 认可 */
    {
        mpv_handle *h = p_create();
        if (!h) {
            fail("mpv_create (options) returned NULL", NULL);
        } else {
            static const char *const opts[][2] = {
                {"config", "no"},
                {"terminal", "no"},
                {"vo", "gpu"},
                {"vo", "gpu-next"},
                {"gpu-api", "d3d11"},
                {"hwdec", "d3d11va"},
                {"hwdec", "d3d11va-copy"},
                {"ao", "wasapi"},
                {"audio-exclusive", "yes"},
                {"audio-spdif", "ac3,eac3,dts,dts-hd,truehd"},
                {"sub-codepage", "auto"},
                {"target-colorspace-hint", "auto"},
            };
            int opt_fail = 0;
            for (size_t i = 0; i < sizeof opts / sizeof opts[0]; i++) {
                int rc = p_setopt(h, opts[i][0], opts[i][1]);
                if (rc < 0) {
                    char msg[128];
                    snprintf(msg, sizeof msg, "option %s=%s rejected", opts[i][0], opts[i][1]);
                    fail(msg, p_err(rc));
                    opt_fail++;
                }
            }
            if (opt_fail == 0)
                pass("all Windows desktop Free/Pro mpv options accepted (d3d11/d3d11va/wasapi/uchardet)");
            p_destroy(h);
        }
    }

    /* 2. 无头播放合成夹具到 EOF */
    if (fixture) {
        mpv_handle *h = p_create();
        if (!h) {
            fail("mpv_create (playback) returned NULL", NULL);
        } else {
            p_setopt(h, "config", "no");
            p_setopt(h, "terminal", "no");
            p_setopt(h, "vo", "null");
            p_setopt(h, "ao", "null");
            p_setopt(h, "idle", "yes");
            p_setopt(h, "keep-open", "no");
            int rc = p_init(h);
            if (rc < 0) {
                fail("mpv_initialize failed", p_err(rc));
                p_destroy(h);
            } else {
                const char *cmd[] = {"loadfile", fixture, NULL};
                if (p_cmd(h, cmd) < 0) {
                    fail("loadfile command failed", fixture);
                } else {
                    int loaded = 0, eof = 0;
                    for (int i = 0; i < 300; i++) {
                        mpv_event *ev = p_wait(h, 0.1);
                        if (!ev) break;
                        if (ev->event_id == MPV_EVENT_FILE_LOADED) {
                            loaded = 1;
                        } else if (ev->event_id == MPV_EVENT_END_FILE) {
                            mpv_event_end_file *end = (mpv_event_end_file *)ev->data;
                            if (end->reason == MPV_END_FILE_REASON_EOF) {
                                eof = 1;
                            } else {
                                fail("playback ended with error", p_err(end->error));
                            }
                            break;
                        }
                    }
                    if (loaded && eof) {
                        pass("headless fixture playback reached EOF");
                    } else {
                        fail("headless fixture playback did not reach EOF", fixture);
                    }
                }
                p_term(h);
            }
        }
    }

    FreeLibrary(hmpv);
    printf("failures: %d\nRESULT: %s\n", failures, failures == 0 ? "PASS" : "FAIL");
    return failures == 0 ? 0 : 1;
}
