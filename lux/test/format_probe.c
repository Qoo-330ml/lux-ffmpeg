/*
 * lux/test/format_probe.c — P0–P4 解码器 / 硬解 / 容器 / BSF 增强端到端验证探针
 *
 * 用法:
 *   ./format_probe --check-registry
 *   ./format_probe --decode <tag> <path> [decoder_name]
 */
#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <string.h>

#include <libavformat/avformat.h>
#include <libavcodec/avcodec.h>
#include <libavcodec/bsf.h>
#include <libavutil/hwcontext.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>

static int fails = 0;

static void ok_check(int cond, const char *fmt, ...)
{
    va_list ap;
    printf("%s ", cond ? "[ok]  " : "[FAIL]");
    va_start(ap, fmt);
    vprintf(fmt, ap);
    va_end(ap);
    printf("\n");
    if (!cond)
        fails++;
}

static int codec_has_hw(const AVCodec *codec, enum AVHWDeviceType dev_type)
{
    int i;
    if (!codec)
        return 0;
    for (i = 0;; i++) {
        const AVCodecHWConfig *cfg = avcodec_get_hw_config(codec, i);
        if (!cfg)
            break;
        if (cfg->device_type == dev_type)
            return 1;
    }
    return 0;
}

static int check_bsf_dovi_opts(const char *bsf_name)
{
    const AVBitStreamFilter *bsf = av_bsf_get_by_name(bsf_name);
    AVBSFContext *ctx = NULL;
    int has_dovi = 0, has_hdr10p = 0;
    if (!bsf) {
        ok_check(0, "0020 BSF %s 未注册", bsf_name);
        return 0;
    }
    if (av_bsf_alloc(bsf, &ctx) < 0 || !ctx || !ctx->priv_data) {
        ok_check(0, "0020 BSF %s av_bsf_alloc 失败", bsf_name);
        av_bsf_free(&ctx);
        return 0;
    }
    has_dovi   = av_opt_find(ctx->priv_data, "remove_dovi", NULL, 0, 0) != NULL;
    has_hdr10p = av_opt_find(ctx->priv_data, "remove_hdr10plus", NULL, 0, 0) != NULL;
    ok_check(has_dovi && has_hdr10p,
             "0020 BSF %s 支持 remove_dovi=%d remove_hdr10plus=%d",
             bsf_name, has_dovi, has_hdr10p);
    av_bsf_free(&ctx);
    return has_dovi && has_hdr10p;
}

static int run_registry_checks(void)
{
    static const char * const decoders[] = {
        /* P0: 原生 LGPL 视频/专业中间格式/无损/封面与序列帧解码器 */
        "vvc", "apv", "prores_raw", "theora", "vp3", "dnxhd", "dvvideo",
        "cfhd", "utvideo", "magicyuv", "lagarith", "qtrle", "aic", "notchlc",
        "speedhq", "dirac", "cavs", "h261", "rawvideo", "v210", "r210", "v410",
        "binkvideo", "smackvid", "png", "apng", "gif", "bmp", "tiff", "jpeg2000",
        "exr", "qoi", "dpx", "cri", "sgi", "targa",
        /* P3: 宽松许可外部解码器 */
        "libvpx", "libvpx-vp9", "libuavs3d", "evc", "libaribcaption",
        NULL
    };
    static const char * const demuxers[] = {
        /* P2/P3: 新增容器与外挂字幕封装 */
        "dash", "ivf", "mxf", "gxf", "lxf", "wtv", "nut", "swf",
        "yuv4mpegpipe", "image2", "apng", "gif", "vvc", "evc", "apv",
        "bink", "smk", "vobsub", "sup", "scc", "stl", "sami",
        "microdvd", "mpl2", "subviewer", "lrc",
        NULL
    };
    static const char * const vt_codecs[] = {
        "h264", "hevc", "av1", "vp9", "prores",
        "mpeg1video", "mpeg2video", "mpeg4", "h263",
        NULL
    };
    static const char * const vk_codecs[] = {
        "ffv1", "prores", "prores_raw", "dpx",
        NULL
    };

    int i, missing_dec = 0, missing_dem = 0, missing_vt = 0, missing_vk = 0;

    for (i = 0; decoders[i]; i++) {
        if (!avcodec_find_decoder_by_name(decoders[i])) {
            printf("[FAIL] 缺少解码器: %s\n", decoders[i]);
            missing_dec++;
            fails++;
        }
    }
    ok_check(missing_dec == 0, "P0/P3 %d 个代表解码器全部已注册", i);

    for (i = 0; demuxers[i]; i++) {
        if (!av_find_input_format(demuxers[i])) {
            printf("[FAIL] 缺少解复用器: %s\n", demuxers[i]);
            missing_dem++;
            fails++;
        }
    }
    ok_check(missing_dem == 0, "P2/P3 %d 个新增容器/外挂字幕 demuxer 全部已注册", i);

    for (i = 0; vt_codecs[i]; i++) {
        const AVCodec *c = avcodec_find_decoder_by_name(vt_codecs[i]);
        if (!codec_has_hw(c, AV_HWDEVICE_TYPE_VIDEOTOOLBOX)) {
            printf("[FAIL] %s 缺少 VideoToolbox hwaccel\n", vt_codecs[i]);
            missing_vt++;
            fails++;
        }
    }
    ok_check(missing_vt == 0, "P1 %d 个 VideoToolbox 硬件解码器全部就绪", i);

    for (i = 0; vk_codecs[i]; i++) {
        const AVCodec *c = avcodec_find_decoder_by_name(vk_codecs[i]);
        if (!codec_has_hw(c, AV_HWDEVICE_TYPE_VULKAN)) {
            printf("[FAIL] %s 缺少 Vulkan Compute hwaccel\n", vk_codecs[i]);
            missing_vk++;
            fails++;
        }
    }
    ok_check(missing_vk == 0, "P1 %d 个 Vulkan Compute 硬件解码器全部就绪", i);

    check_bsf_dovi_opts("hevc_metadata");
    check_bsf_dovi_opts("av1_metadata");

    printf("registry_failures: %d\n", fails);
    return fails ? 1 : 0;
}

static int run_decode(const char *tag, const char *path, const char *dec_override)
{
    AVFormatContext *fmt = NULL;
    AVCodecContext *dec_ctx = NULL;
    const AVCodec *dec = NULL;
    AVPacket *pkt = NULL;
    AVFrame *frm = NULL;
    int vstream = -1, frames = 0, ret = 0;
    int width = 0, height = 0;
    enum AVPixelFormat pix_fmt = AV_PIX_FMT_NONE;

    if (avformat_open_input(&fmt, path, NULL, NULL) < 0) {
        fprintf(stderr, "avformat_open_input failed: %s\n", path);
        return 1;
    }
    if (avformat_find_stream_info(fmt, NULL) < 0) {
        fprintf(stderr, "avformat_find_stream_info failed: %s\n", path);
        avformat_close_input(&fmt);
        return 1;
    }
    vstream = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (vstream < 0) {
        fprintf(stderr, "no video stream in %s\n", path);
        avformat_close_input(&fmt);
        return 1;
    }

    if (dec_override && dec_override[0])
        dec = avcodec_find_decoder_by_name(dec_override);
    else
        dec = avcodec_find_decoder(fmt->streams[vstream]->codecpar->codec_id);
    if (!dec) {
        fprintf(stderr, "decoder not found for %s\n", tag);
        avformat_close_input(&fmt);
        return 1;
    }

    dec_ctx = avcodec_alloc_context3(dec);
    pkt = av_packet_alloc();
    frm = av_frame_alloc();
    if (!dec_ctx || !pkt || !frm ||
        avcodec_parameters_to_context(dec_ctx, fmt->streams[vstream]->codecpar) < 0 ||
        avcodec_open2(dec_ctx, dec, NULL) < 0) {
        fprintf(stderr, "avcodec_open2 failed for %s (%s)\n", tag, dec->name);
        ret = 1;
        goto out;
    }

    while (frames < 30 && av_read_frame(fmt, pkt) >= 0) {
        if (pkt->stream_index == vstream) {
            if (avcodec_send_packet(dec_ctx, pkt) >= 0) {
                while (avcodec_receive_frame(dec_ctx, frm) >= 0) {
                    if (frames == 0) {
                        width   = frm->width;
                        height  = frm->height;
                        pix_fmt = (enum AVPixelFormat)frm->format;
                    }
                    frames++;
                }
            }
        }
        av_packet_unref(pkt);
    }
    avcodec_send_packet(dec_ctx, NULL);
    while (frames < 30 && avcodec_receive_frame(dec_ctx, frm) >= 0) {
        if (frames == 0) {
            width   = frm->width;
            height  = frm->height;
            pix_fmt = (enum AVPixelFormat)frm->format;
        }
        frames++;
    }

    printf("decode[%s]: demuxer=%s decoder=%s frames=%d size=%dx%d pix_fmt=%s\n",
           tag,
           fmt->iformat && fmt->iformat->name ? fmt->iformat->name : "unknown",
           dec->name,
           frames, width, height,
           av_get_pix_fmt_name(pix_fmt) ? av_get_pix_fmt_name(pix_fmt) : "none");
    if (frames <= 0)
        ret = 1;

out:
    av_frame_free(&frm);
    av_packet_free(&pkt);
    avcodec_free_context(&dec_ctx);
    avformat_close_input(&fmt);
    return ret;
}

int main(int argc, char **argv)
{
    if (argc >= 2 && strcmp(argv[1], "--check-registry") == 0)
        return run_registry_checks();
    if (argc >= 4 && strcmp(argv[1], "--decode") == 0)
        return run_decode(argv[2], argv[3], argc >= 5 ? argv[4] : NULL);

    fprintf(stderr, "usage: %s --check-registry | --decode <tag> <path> [decoder]\n", argv[0]);
    return 2;
}
