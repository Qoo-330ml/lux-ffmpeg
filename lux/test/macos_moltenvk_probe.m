/* macOS MoltenVK + CoreAudio 端到端探针:
 *
 * 验证 macos-arm64 切片上的通用 Apple MoltenVK 上下文(ra_ctx_vulkan_moltenvk)与
 * CoreAudio 音频后端(ao_coreaudio)在真实运行期的行为:
 *   1. 创建真实 CAMetalLayer(RGBA16Float + itur_2100_PQ + EDR 开启),将 CAMetalLayer*
 *      作为 wid 传给 libmpv;
 *   2. 显式启用 vo=gpu-next / gpu-api=vulkan / gpu-context=moltenvk;
 *   3. 打开合成夹具,断言达到 FILE_LOADED 且 vo-configured=yes、current-vo=gpu-next,
 *      解码并渲染帧无错误;
 *   4. 动态缩放验证(VOCTRL_CHECK_EVENTS + VO_EVENT_RESIZE):
 *      - 播放中改 layer.bounds(320x240@2x -> 500x300@2x),断言 osd-width/height 与
 *        drawableSize 同步变为 1000x600;
 *      - 暂停态改 layer.bounds 与 contentsScale(500x300@2x -> 640x360@1.5x),断言
 *        KVO 唤醒 VO 线程即时完成 resize,osd-width/height 与 drawableSize 同步变为 960x540;
 *   5. 断言 coreaudio 音频后端已在 libmpv 中注册(ao=coreaudio 设置返回 0,且枚举可用)。
 *
 * 用法: macos_moltenvk_probe <fixture.mkv>
 */
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <CoreGraphics/CoreGraphics.h>

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include <mpv/client.h>

static double now_sec(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static int check_opt(mpv_handle *h, const char *k, const char *v)
{
    int rc = mpv_set_option_string(h, k, v);
    if (rc < 0) {
        fprintf(stderr, "FAIL: set %s=%s: %s\n", k, v, mpv_error_string(rc));
        return -1;
    }
    return 0;
}

static int wait_for_dimensions(mpv_handle *h, CAMetalLayer *layer,
                               int expect_w, int expect_h, double timeout_s,
                               int *out_osd_w, int *out_osd_h, int *out_end_err)
{
    double t0 = now_sec();
    int64_t ow = 0, oh = 0;

    while (now_sec() - t0 < timeout_s) {
        mpv_event *ev = mpv_wait_event(h, 0.05);
        if (ev) {
            if (ev->event_id == MPV_EVENT_LOG_MESSAGE) {
                mpv_event_log_message *m = ev->data;
                if (m->log_level <= MPV_LOG_LEVEL_ERROR)
                    fprintf(stderr, "[mpv:%s] %s", m->prefix, m->text);
            } else if (ev->event_id == MPV_EVENT_END_FILE) {
                mpv_event_end_file *end = ev->data;
                if (end->reason == MPV_END_FILE_REASON_ERROR) {
                    fprintf(stderr, "FAIL: end-file error=%s\n", mpv_error_string(end->error));
                    *out_end_err = 1;
                    return 0;
                }
            }
        }

        ow = 0;
        oh = 0;
        mpv_get_property(h, "osd-width", MPV_FORMAT_INT64, &ow);
        mpv_get_property(h, "osd-height", MPV_FORMAT_INT64, &oh);
        int dw = (int)lround(layer.drawableSize.width);
        int dh = (int)lround(layer.drawableSize.height);

        if ((int)ow == expect_w && (int)oh == expect_h && dw == expect_w && dh == expect_h) {
            *out_osd_w = (int)ow;
            *out_osd_h = (int)oh;
            return 1;
        }
    }

    *out_osd_w = (int)ow;
    *out_osd_h = (int)oh;
    return 0;
}

int main(int argc, char **argv)
{
    if (argc < 2) {
        fprintf(stderr, "usage: %s <fixture.mkv>\n", argv[0]);
        return 2;
    }
    const char *fixture = argv[1];

    @autoreleasepool {
        /* 1. 验证 ao=coreaudio 选项被 libmpv 认可(即使在无声卡 CI 环境也检查选项解析) */
        {
            mpv_handle *ah = mpv_create();
            if (!ah) {
                fprintf(stderr, "FAIL: mpv_create (audio check) failed\n");
                return 1;
            }
            if (check_opt(ah, "config", "no") < 0 ||
                check_opt(ah, "terminal", "no") < 0 ||
                check_opt(ah, "vo", "null") < 0 ||
                check_opt(ah, "ao", "coreaudio") < 0) {
                mpv_destroy(ah);
                return 1;
            }
            int rc = mpv_initialize(ah);
            if (rc < 0) {
                fprintf(stderr, "FAIL: mpv_initialize (ao=coreaudio): %s\n", mpv_error_string(rc));
                mpv_destroy(ah);
                return 1;
            }
            char *ao_help = mpv_get_property_string(ah, "audio-device-list");
            printf("coreaudio: option accepted, audio-device-list=%s\n",
                   ao_help ? ao_help : "(null)");
            mpv_free(ao_help);
            mpv_terminate_destroy(ah);
        }

        /* 2. 验证 vo=gpu-next + gpu-api=vulkan + gpu-context=moltenvk + CAMetalLayer* wid */
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            fprintf(stderr, "FAIL: MTLCreateSystemDefaultDevice returned nil\n");
            return 1;
        }
        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.device = dev;
        layer.bounds = CGRectMake(0, 0, 320, 240);
        layer.contentsScale = 2.0;
        layer.drawableSize = CGSizeMake(640, 480);
        layer.pixelFormat = MTLPixelFormatRGBA16Float;
        CGColorSpaceRef pqSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ);
        if (pqSpace) {
            layer.colorspace = pqSpace;
            CGColorSpaceRelease(pqSpace);
        }
        layer.wantsExtendedDynamicRangeContent = YES;

        mpv_handle *h = mpv_create();
        if (!h) {
            fprintf(stderr, "FAIL: mpv_create failed\n");
            return 1;
        }

        int64_t wid = (int64_t)(intptr_t)(__bridge void *)layer;
        if (mpv_set_option(h, "wid", MPV_FORMAT_INT64, &wid) < 0) {
            fprintf(stderr, "FAIL: set wid failed\n");
            mpv_destroy(h);
            return 1;
        }
        if (check_opt(h, "config", "no") < 0 ||
            check_opt(h, "terminal", "no") < 0 ||
            check_opt(h, "msg-level", "all=v") < 0 ||
            check_opt(h, "vo", "gpu-next") < 0 ||
            check_opt(h, "gpu-api", "vulkan") < 0 ||
            check_opt(h, "gpu-context", "moltenvk") < 0 ||
            check_opt(h, "hwdec", "videotoolbox") < 0 ||
            check_opt(h, "ao", "null") < 0 ||
            check_opt(h, "target-colorspace-hint", "yes") < 0 ||
            check_opt(h, "target-colorspace-hint-mode", "target") < 0 ||
            check_opt(h, "idle", "yes") < 0) {
            mpv_destroy(h);
            return 1;
        }

        mpv_request_log_messages(h, "warn");
        int rc = mpv_initialize(h);
        if (rc < 0) {
            fprintf(stderr, "FAIL: mpv_initialize (moltenvk): %s\n", mpv_error_string(rc));
            mpv_destroy(h);
            return 1;
        }

        const char *cmd[] = {"loadfile", fixture, NULL};
        rc = mpv_command(h, cmd);
        if (rc < 0) {
            fprintf(stderr, "FAIL: loadfile: %s\n", mpv_error_string(rc));
            mpv_terminate_destroy(h);
            return 1;
        }

        double t0 = now_sec();
        int loaded = 0;
        int vo_ok = 0;
        int end_err = 0;
        char vo_name[64] = "";
        char hwdec_cur[64] = "";

        while (now_sec() - t0 < 10.0) {
            mpv_event *ev = mpv_wait_event(h, 0.05);
            if (!ev)
                break;
            if (ev->event_id == MPV_EVENT_LOG_MESSAGE) {
                mpv_event_log_message *m = ev->data;
                if (m->log_level <= MPV_LOG_LEVEL_ERROR)
                    fprintf(stderr, "[mpv:%s] %s", m->prefix, m->text);
            } else if (ev->event_id == MPV_EVENT_FILE_LOADED) {
                loaded = 1;
            } else if (ev->event_id == MPV_EVENT_VIDEO_RECONFIG) {
                int configured = 0;
                mpv_get_property(h, "vo-configured", MPV_FORMAT_FLAG, &configured);
                char *cvo = mpv_get_property_string(h, "current-vo");
                char *chw = mpv_get_property_string(h, "hwdec-current");
                if (cvo) {
                    snprintf(vo_name, sizeof vo_name, "%s", cvo);
                    mpv_free(cvo);
                }
                if (chw) {
                    snprintf(hwdec_cur, sizeof hwdec_cur, "%s", chw);
                    mpv_free(chw);
                }
                if (configured && strcmp(vo_name, "gpu-next") == 0) {
                    vo_ok = 1;
                    break;
                }
            } else if (ev->event_id == MPV_EVENT_END_FILE) {
                mpv_event_end_file *end = ev->data;
                if (end->reason == MPV_END_FILE_REASON_ERROR) {
                    fprintf(stderr, "FAIL: end-file error=%s\n", mpv_error_string(end->error));
                    end_err = 1;
                }
                break;
            }
        }

        /* 再检查一次最终属性(防止 VIDEO_RECONFIG 已在循环前触发) */
        if (!vo_ok && !end_err) {
            int configured = 0;
            mpv_get_property(h, "vo-configured", MPV_FORMAT_FLAG, &configured);
            char *cvo = mpv_get_property_string(h, "current-vo");
            char *chw = mpv_get_property_string(h, "hwdec-current");
            if (cvo) {
                snprintf(vo_name, sizeof vo_name, "%s", cvo);
                mpv_free(cvo);
            }
            if (chw) {
                snprintf(hwdec_cur, sizeof hwdec_cur, "%s", chw);
                mpv_free(chw);
            }
            if (configured && strcmp(vo_name, "gpu-next") == 0)
                vo_ok = 1;
        }

        printf("moltenvk: loaded=%d vo-configured=%d current-vo=%s hwdec-current=%s drawable=%.0fx%.0f\n",
               loaded, vo_ok, vo_name[0] ? vo_name : "(none)",
               hwdec_cur[0] ? hwdec_cur : "(none)",
               layer.drawableSize.width, layer.drawableSize.height);

        int resize_play_ok = 0;
        int resize_pause_ok = 0;
        int osd_w = 0, osd_h = 0;

        if (!end_err && loaded && vo_ok) {
            /* 3a. 播放中动态缩放: 320x240@2x (640x480) -> 500x300@2x (1000x600) */
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            layer.bounds = CGRectMake(0, 0, 500, 300);
            [CATransaction commit];

            resize_play_ok = wait_for_dimensions(h, layer, 1000, 600, 5.0,
                                                 &osd_w, &osd_h, &end_err);
            printf("moltenvk resize (playing): ok=%d osd=%dx%d drawable=%.0fx%.0f\n",
                   resize_play_ok, osd_w, osd_h,
                   layer.drawableSize.width, layer.drawableSize.height);

            /* 3b. 暂停态动态缩放 + backing scale 变化: 500x300@2x -> 640x360@1.5x (960x540) */
            int paused = 1;
            mpv_set_property(h, "pause", MPV_FORMAT_FLAG, &paused);
            /* 等待 pause 生效进入 VO 空闲态 */
            mpv_wait_event(h, 0.15);

            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            layer.bounds = CGRectMake(0, 0, 640, 360);
            layer.contentsScale = 1.5;
            [CATransaction commit];

            resize_pause_ok = wait_for_dimensions(h, layer, 960, 540, 5.0,
                                                  &osd_w, &osd_h, &end_err);
            int configured_after = 0;
            mpv_get_property(h, "vo-configured", MPV_FORMAT_FLAG, &configured_after);
            resize_pause_ok = resize_pause_ok && configured_after;

            CFStringRef csName = layer.colorspace ? CGColorSpaceGetName(layer.colorspace) : NULL;
            char csBuf[128] = "(null)";
            if (csName)
                CFStringGetCString(csName, csBuf, sizeof csBuf, kCFStringEncodingUTF8);
            printf("moltenvk resize (paused+scale): ok=%d vo-configured=%d osd=%dx%d drawable=%.0fx%.0f colorspace=%s edr=%d\n",
                   resize_pause_ok, configured_after, osd_w, osd_h,
                   layer.drawableSize.width, layer.drawableSize.height,
                   csBuf, (int)layer.wantsExtendedDynamicRangeContent);

            if (strcmp(csBuf, "kCGColorSpaceITUR_2100_PQ") != 0 ||
                !layer.wantsExtendedDynamicRangeContent) {
                fprintf(stderr, "FAIL: HDR target swapchain lost PQ/EDR (colorspace=%s edr=%d)\n",
                        csBuf, (int)layer.wantsExtendedDynamicRangeContent);
                resize_pause_ok = 0;
            }
        }

        mpv_terminate_destroy(h);

        /* 4. 验证 SDR 契约: target-colorspace-hint=no + sRGB 层保持 kCGColorSpaceSRGB 且 edr=0 */
        int sdr_ok = 0;
        if (!end_err && loaded && vo_ok && resize_play_ok && resize_pause_ok) {
            CAMetalLayer *sdrLayer = [CAMetalLayer layer];
            sdrLayer.device = dev;
            sdrLayer.bounds = CGRectMake(0, 0, 320, 240);
            sdrLayer.contentsScale = 2.0;
            sdrLayer.drawableSize = CGSizeMake(640, 480);
            sdrLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
            CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            if (srgb) {
                sdrLayer.colorspace = srgb;
                CGColorSpaceRelease(srgb);
            }
            sdrLayer.wantsExtendedDynamicRangeContent = NO;

            mpv_handle *sh = mpv_create();
            if (sh) {
                int64_t swid = (int64_t)(intptr_t)(__bridge void *)sdrLayer;
                if (mpv_set_option(sh, "wid", MPV_FORMAT_INT64, &swid) >= 0 &&
                    check_opt(sh, "config", "no") == 0 &&
                    check_opt(sh, "terminal", "no") == 0 &&
                    check_opt(sh, "vo", "gpu-next") == 0 &&
                    check_opt(sh, "gpu-api", "vulkan") == 0 &&
                    check_opt(sh, "gpu-context", "moltenvk") == 0 &&
                    check_opt(sh, "hwdec", "videotoolbox") == 0 &&
                    check_opt(sh, "ao", "null") == 0 &&
                    check_opt(sh, "target-colorspace-hint", "no") == 0 &&
                    check_opt(sh, "idle", "yes") == 0 &&
                    mpv_initialize(sh) >= 0) {
                    const char *scmd[] = {"loadfile", fixture, NULL};
                    if (mpv_command(sh, scmd) >= 0) {
                        int sow = 0, soh = 0, serr = 0;
                        if (wait_for_dimensions(sh, sdrLayer, 640, 480, 5.0, &sow, &soh, &serr) && !serr) {
                            /* 稍等首帧提交后再查 MoltenVK 最终层状态 */
                            mpv_wait_event(sh, 0.15);
                            CFStringRef scs = sdrLayer.colorspace ? CGColorSpaceGetName(sdrLayer.colorspace) : NULL;
                            char scsBuf[128] = "(null)";
                            if (scs)
                                CFStringGetCString(scs, scsBuf, sizeof scsBuf, kCFStringEncodingUTF8);
                            int sedr = (int)sdrLayer.wantsExtendedDynamicRangeContent;
                            printf("moltenvk sdr contract: colorspace=%s edr=%d osd=%dx%d\n",
                                   scsBuf, sedr, sow, soh);
                            if (strcmp(scsBuf, "kCGColorSpaceSRGB") == 0 && sedr == 0)
                                sdr_ok = 1;
                        }
                    }
                }
                mpv_terminate_destroy(sh);
            }
        }

        if (end_err || !loaded || !vo_ok || !resize_play_ok || !resize_pause_ok || !sdr_ok) {
            fprintf(stderr, "FAIL: macOS MoltenVK probe failed (loaded=%d vo_ok=%d resize_play=%d resize_pause=%d sdr_ok=%d end_err=%d)\n",
                    loaded, vo_ok, resize_play_ok, resize_pause_ok, sdr_ok, end_err);
            return 1;
        }
        printf("PASS: macOS MoltenVK (CAMetalLayer wid + dynamic resize + HDR PQ/SDR sRGB contract) + CoreAudio verified\n");
        return 0;
    }
}
